import math
import rclpy
from rclpy.node import Node
from sensor_msgs.msg import JointState

class RobotStatePublisher(Node):

    def __init__(self):
        super().__init__("robot_state_publisher")

        # Create publisher of message type 'JointState' onto the /joint_states topic
        self.joint_pub = self.create_publisher(JointState, 'joint_states', 10)
        self.joint_state = JointState()   

        # Create a timer of frequency 100Hz (T = 0.01 s)
        self.timer = self.create_timer(0.01, self.timer_callback)
        self.i = 0

    def timer_callback(self):
        now = self.get_clock().now()

        # Joint Publisher                       # creation
        self.joint_state.header.stamp = now.to_msg()             # time in header
        self.joint_state.name = ['revolute_2', 'revolute_1']  # list of joints
        self.joint_state.position = [2, 5]                     # value of joints

        # Wrap up
        self.joint_pub.publish(self.joint_state)
        self.i +=1


def main():
    print('Hi from robot_visualization.')
    rclpy.init()
    robot_state_publisher = RobotStatePublisher()
    rclpy.spin(robot_state_publisher)

    robot_state_publisher.destroy_node()
    rclpy.shutdown()


if __name__ == '__main__':
    main()
